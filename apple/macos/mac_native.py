"""macOS 的系统接口（移植版新增，只在 macOS 上导入）。

对应 Windows 版里的：
- 钥匙串 + AES-256-GCM      ←→ DPAPI（secure_store.py、网盘引擎）
- 全局快捷键（Carbon）       ←→ RegisterHotKey（hotkey.py）
- 子进程看门狗               ←→ Job Object（proc_job.py）
- 文件锁 + 唤醒文件          ←→ Mutex + Event（single_instance.py）
- 废纸篓、窗口列表、标题栏、防睡眠
"""
import ctypes
import fcntl
import hashlib
import hmac
import os
import subprocess
import threading

from apple.macos.wording import data_base

# Importing app.config applies pending data. Resolve the lock path before that import.
DATA = os.path.join(data_base(), 'VideoDownloader')

# ---------------------------------------------------------------- 钥匙串里的密钥
# 登录信息本身还是一个个加密文件，钥匙串里只放一把 32 字节的随机密钥。
_STANDARD_DATA = os.path.join(os.path.expanduser('~'), 'Library', 'Application Support', 'VideoDownloader')
_SERVICE = 'LinkDownloader'
if os.path.abspath(DATA) != _STANDARD_DATA:      # 数据目录指到了别处（测试）：用另一把密钥，不碰正式的
    _SERVICE += '.' + hashlib.sha1(os.path.abspath(DATA).encode('utf-8')).hexdigest()[:12]
_ACCOUNT = 'login-encryption-key'
_NOT_FOUND = -25300         # errSecItemNotFound
_key = None
_key_lock = threading.Lock()
_keychain_api = None        # None = macOS Security.framework; tests may inject an in-memory fake


def _security():
    if _keychain_api is not None:
        return _keychain_api
    import Security as S
    return S


def _keychain_query():
    S = _security()
    return {S.kSecClass: S.kSecClassGenericPassword, S.kSecAttrService: _SERVICE, S.kSecAttrAccount: _ACCOUNT}


def master_key():
    """钥匙串里的密钥；第一次用时生成。读不到（用户点了「拒绝」、钥匙串锁着）抛 OSError：
    这时绝不能另外生成一把，不然以前保存的登录信息就全都解不开了。"""
    global _key
    with _key_lock:
        if _key is not None:
            return _key
        S = _security()
        status, data = S.SecItemCopyMatching({**_keychain_query(), S.kSecReturnData: True}, None)
        if status == _NOT_FOUND:
            data = os.urandom(32)
            status, _ = S.SecItemAdd({**_keychain_query(), S.kSecValueData: data,
                                      S.kSecAttrLabel: '链接解析下载器：登录信息的密钥'}, None)
        if status != 0:
            raise OSError(f'读不到系统钥匙串里的密钥（错误 {status}）。弹出钥匙串的提示时请点「始终允许」')
        data = bytes(data)
        if len(data) != 32:
            raise OSError('系统钥匙串里的密钥不对')
        _key = data
        return _key


def forget_key():
    """从钥匙串里删掉密钥（测试用）"""
    global _key
    S = _security()
    with _key_lock:
        _key = None
        return S.SecItemDelete(_keychain_query())


def encrypt(data):
    from Cryptodome.Cipher import AES
    nonce = os.urandom(12)
    body, tag = AES.new(master_key(), AES.MODE_GCM, nonce=nonce).encrypt_and_digest(data)
    return nonce + body + tag


def decrypt(blob):
    """对不上（文件坏了、换了电脑）抛 ValueError"""
    from Cryptodome.Cipher import AES
    if len(blob) < 28:
        raise ValueError('加密数据不完整')
    return AES.new(master_key(), AES.MODE_GCM, nonce=blob[:12]).decrypt_and_verify(blob[12:-16], blob[-16:])


def engine_key():
    """给网盘引擎的密钥（64 位十六进制）：由上面那把推出来的另一把，引擎拿不到原来的"""
    return hmac.new(master_key(), b'pan-engine', hashlib.sha256).hexdigest()


# ---------------------------------------------------------------- 全局快捷键（不需要「辅助功能」权限）
_CMD, _SHIFT, _OPTION, _CONTROL = 0x100, 0x200, 0x800, 0x1000
_MODS = {'ctrl': _CONTROL, 'control': _CONTROL, 'alt': _OPTION, 'option': _OPTION, 'opt': _OPTION, 'shift': _SHIFT,
         'win': _CMD, 'cmd': _CMD, 'command': _CMD}
# 虚拟键码按键的位置编号，和字母顺序没有关系
_KEYS = dict(A=0, S=1, D=2, F=3, H=4, G=5, Z=6, X=7, C=8, V=9, B=11, Q=12, W=13, E=14, R=15, Y=16, T=17, O=31, U=32, I=34,
             P=35, L=37, J=38, K=40, N=45, M=46, F1=122, F2=120, F3=99, F4=118, F5=96, F6=97, F7=98, F8=100, F9=101,
             F10=109, F11=103, F12=111)
_KEYS.update({'1': 18, '2': 19, '3': 20, '4': 21, '5': 23, '6': 22, '7': 26, '8': 28, '9': 25, '0': 29})


def parse_hotkey(seq):
    """'Ctrl+Option+D' → (键码, 修饰键)；格式不对返回 None。"""
    parts = [p for p in (seq or '').replace(' ', '').split('+') if p]
    if len(parts) < 2 or any(p.lower() not in _MODS for p in parts[:-1]):
        return None
    mods = 0
    for p in parts[:-1]:
        mods |= _MODS[p.lower()]
    key = _KEYS.get(parts[-1].upper())
    if key is None or not mods & (_CMD | _OPTION | _CONTROL):
        return None
    return key, mods


class _EventTypeSpec(ctypes.Structure):
    _fields_ = [('eventClass', ctypes.c_uint32), ('eventKind', ctypes.c_uint32)]


class _HotKeyID(ctypes.Structure):
    _fields_ = [('signature', ctypes.c_uint32), ('id', ctypes.c_uint32)]


_HANDLER = ctypes.CFUNCTYPE(ctypes.c_int32, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)


class HotKey:
    """一个全局快捷键。callback 在界面线程里调用。"""

    def __init__(self, callback):
        self._ref = None
        c = self._carbon = ctypes.CDLL('/System/Library/Frameworks/Carbon.framework/Carbon')
        c.GetEventDispatcherTarget.restype = ctypes.c_void_p
        c.InstallEventHandler.argtypes = [ctypes.c_void_p, _HANDLER, ctypes.c_ulong, ctypes.POINTER(_EventTypeSpec),
                                          ctypes.c_void_p, ctypes.c_void_p]
        c.RegisterEventHotKey.argtypes = [ctypes.c_uint32, ctypes.c_uint32, _HotKeyID, ctypes.c_void_p, ctypes.c_uint32,
                                          ctypes.POINTER(ctypes.c_void_p)]
        c.UnregisterEventHotKey.argtypes = [ctypes.c_void_p]

        def fired(_next, _event, _data):
            callback()
            return 0
        self._handler = _HANDLER(fired)         # 要一直留着：被回收的话系统一调用就崩溃
        spec = _EventTypeSpec(int.from_bytes(b'keyb', 'big'), 5)        # kEventHotKeyPressed
        self._target = c.GetEventDispatcherTarget()
        self.ok = c.InstallEventHandler(self._target, self._handler, 1, ctypes.byref(spec), None, None) == 0

    def register(self, seq):
        self.unregister()
        parsed = parse_hotkey(seq)
        if not parsed or not self.ok:
            return False
        ref = ctypes.c_void_p()
        if self._carbon.RegisterEventHotKey(parsed[0], parsed[1], _HotKeyID(int.from_bytes(b'LDhk', 'big'), 1),
                                            self._target, 0, ctypes.byref(ref)) != 0:
            return False
        self._ref = ref
        return True

    def unregister(self):
        if self._ref:
            self._carbon.UnregisterEventHotKey(self._ref)
            self._ref = None


# ---------------------------------------------------------------- 子进程跟着软件一起退出
# macOS 没有 Job Object。开一个很小的 sh 看着：启动了哪些子进程就从管道告诉它；软件不管怎么没的（退出、崩溃、被强制结束），
# 管道都会断开，它就把还在的子进程结束掉。进程号可能已经被系统分给了别的程序，所以先核对程序名。
_WATCH = r'''
list=""
while read -r pid name; do list="$list $pid:$name"; done
same() { [ "$(ps -ww -o comm= -p "$1" 2>/dev/null | sed 's:.*/::;s/ /_/g')" = "$2" ]; }
for s in TERM KILL; do
  left=""
  for x in $list; do
    if same "${x%%:*}" "${x#*:}"; then kill -$s "${x%%:*}" 2>/dev/null; left=1; fi
  done
  [ -n "$left" ] || exit 0
  sleep 3
done
'''
_watcher = None
_watch_lock = threading.Lock()


def start_watchdog():
    global _watcher
    if _watcher is None:
        _watcher = subprocess.Popen(['/bin/sh', '-c', _WATCH], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL, start_new_session=True)


def watch(pid, program):
    if _watcher is None:
        return
    name = os.path.basename(os.fsdecode(program)).replace(' ', '_')
    try:
        with _watch_lock:
            _watcher.stdin.write(f'{pid} {name}\n'.encode('utf-8'))
            _watcher.stdin.flush()
    except (OSError, ValueError):
        pass


_awake = None
_awake_want = False
_awake_lock = threading.Lock()


def _reap(proc):
    """在后台线程里等子进程退出，避免阻塞界面线程、也不留僵尸进程。"""
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        try:
            proc.kill()
            proc.wait(timeout=2)
        except (OSError, subprocess.SubprocessError):
            pass
    except OSError:
        pass


def _stop_proc(proc):
    if proc is None or proc.poll() is not None:
        return
    try:
        proc.terminate()
    except OSError:
        pass
    threading.Thread(target=_reap, args=(proc,), daemon=True).start()


def stay_awake(active=True):
    """下载等干活期间保持一个长驻 caffeinate 阻止空闲睡眠（屏幕照常会关），不忙时释放。
    全程不阻塞调用线程（不在界面线程里 wait()）。"""
    global _awake, _awake_want
    if not active:
        with _awake_lock:
            _awake_want = False
            old, _awake = _awake, None
        _stop_proc(old)
        return
    with _awake_lock:
        _awake_want = True
        if _awake is not None and _awake.poll() is None:
            return
    proc = subprocess.Popen(
        ['/usr/bin/caffeinate', '-i', '-w', str(os.getpid())],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    to_stop = None
    with _awake_lock:
        if not _awake_want or (_awake is not None and _awake.poll() is None):
            to_stop = proc
        else:
            _awake = proc
    _stop_proc(to_stop)


# ---------------------------------------------------------------- 只开一个
class InstanceLock:
    """数据目录里的文件锁（进程没了系统自动放开）。第二个实例改一下唤醒文件就退出，第一个看到以后弹出窗口。"""

    def __init__(self):
        os.makedirs(DATA, exist_ok=True)
        self._wake = os.path.join(DATA, 'instance.wake')
        self._file = open(os.path.join(DATA, 'instance.lock'), 'w')
        try:
            fcntl.flock(self._file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.primary = True
        except OSError:
            self.primary = False
            with open(self._wake, 'w') as f:
                f.write(str(os.getpid()))
        self._seen = self._mtime()

    def _mtime(self):
        try:
            return os.stat(self._wake).st_mtime_ns
        except OSError:
            return 0

    def activation_requested(self):
        now = self._mtime()
        if now == self._seen:
            return False
        self._seen = now
        return True

    def close(self):
        if self._file is not None:
            self._file.close()
            self._file = None


# ---------------------------------------------------------------- 别的
def ensure_ssl_certs():
    """打包后的 Python 自带的 OpenSSL 不读系统钥匙串，也没有默认 CA 路径；
    没配 SSL_CERT_FILE 时指到随包带进来的 certifi 根证书，让 urllib / ssl 等都能正常校验证书。"""
    if os.environ.get('SSL_CERT_FILE'):
        return os.environ['SSL_CERT_FILE']
    try:
        import certifi
        ca = certifi.where()
    except Exception:  # noqa: BLE001
        return None
    if ca and os.path.isfile(ca):
        os.environ['SSL_CERT_FILE'] = ca
        return ca
    return None


_trash_file_manager = None  # None = NSFileManager.defaultManager(); tests may inject a temp-dir fake


def _file_manager():
    if _trash_file_manager is not None:
        return _trash_file_manager
    from Foundation import NSFileManager
    return NSFileManager.defaultManager()


def trash(path):
    """移到废纸篓；失败返回 False"""
    from Foundation import NSURL
    path = os.path.abspath(path)
    ok, _url, _err = _file_manager().trashItemAtURL_resultingItemURL_error_(
        NSURL.fileURLWithPath_(path), None, None)
    return bool(ok) and not os.path.exists(path)


def windows(pid):
    """这个进程的普通窗口：(正在屏幕上的编号, 全部的编号)。只看窗口在不在，不需要「屏幕录制」权限。
    系统会给每个程序留一个从来不显示的窗口，所以「全部」不等于用户开着的；最小化、在别的桌面上的只在「全部」里，关掉的两边都没有。"""
    import Quartz as Q
    shown, every = set(), set()
    for w in Q.CGWindowListCopyWindowInfo(Q.kCGWindowListOptionAll, Q.kCGNullWindowID) or ():
        if w.get('kCGWindowOwnerPID') == pid and w.get('kCGWindowLayer') == 0:
            b = w.get('kCGWindowBounds') or {}
            every.add(w['kCGWindowNumber'])
            if w.get('kCGWindowIsOnscreen') and b.get('Width', 0) > 200 and b.get('Height', 0) > 200:
                shown.add(w['kCGWindowNumber'])
    return shown, every


def hide_title(win):
    """标题栏里不写窗口名字（界面自己铺到顶上了）。窗口名字还在，「窗口」菜单、调度中心里看得到。"""
    import objc
    view = objc.objc_object(c_void_p=ctypes.c_void_p(int(win.winId())))
    view.window().setTitleVisibility_(1)        # NSWindowTitleHidden


def activate():
    """把软件提到最前面（从全局快捷键、菜单栏图标弹出窗口时）"""
    from AppKit import NSApplication
    NSApplication.sharedApplication().activateIgnoringOtherApps_(True)


def voice_over():
    """「旁白」是不是开着"""
    from AppKit import NSWorkspace
    return bool(NSWorkspace.sharedWorkspace().isVoiceOverEnabled())


def translate_menu():
    """屏幕左上角的应用菜单换成中文。Qt 创建它的时候翻译还没装上，自带的中文翻译里也没有这几条。"""
    from AppKit import NSApplication
    menu = NSApplication.sharedApplication().mainMenu()
    if menu is None or not menu.numberOfItems():
        return
    for item in menu.itemAtIndex_(0).submenu().itemArray():
        title = item.title()
        for en, zh in (('Hide Others', '隐藏其他'), ('Show All', '全部显示'), ('Services', '服务'), ('Hide ', '隐藏 '), ('Quit ', '退出 ')):
            if title.startswith(en):
                item.setTitle_(zh + title[len(en):])
                break
