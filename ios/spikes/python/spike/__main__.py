"""在 iOS 模拟器里的 CPython 3.13（BeeWare Python-Apple-support）上跑：yt-dlp 和共用的 app/ 模块能不能导入、能不能解析。

由 CPython 的 iOS testbed 启动（python -m spike），输出以 SPIKE 开头，CI 里 grep 出来看。
"""
import os
import platform
import sys
import tempfile
import time


def say(*a):
    print('SPIKE', *a, flush=True)


say('python', sys.version.replace('\n', ' '), '| sys.platform =', sys.platform, '|', platform.platform())
home = tempfile.mkdtemp()
os.environ['APPDATA'] = home
os.environ.setdefault('HOME', home)

for mod in ('ssl', 'sqlite3', 'hashlib', 'lzma', 'bz2', 'zlib', 'ctypes', 'xml.etree.ElementTree', 'http.cookiejar',
            'asyncio', 'concurrent.futures', 'multiprocessing', 'subprocess', 'certifi', 'requests', 'segno'):
    try:
        __import__(mod)
        say('import ok', mod)
    except Exception as e:  # noqa: BLE001
        say('import FAIL', mod, repr(e)[:200])

import ssl  # noqa: E402

say('openssl', ssl.OPENSSL_VERSION)
try:
    import subprocess
    subprocess.run(['/bin/echo', 'x'], check=True, capture_output=True)
    say('subprocess ok')
except Exception as e:  # noqa: BLE001
    say('subprocess FAIL (iOS 不能启动子进程，预期如此)', repr(e)[:200])

t = time.time()
import yt_dlp  # noqa: E402

say('yt_dlp', yt_dlp.version.__version__, 'import', round(time.time() - t, 2), 's')
from yt_dlp.extractor import gen_extractor_classes  # noqa: E402

t = time.time()
say('extractors', len(list(gen_extractor_classes())), round(time.time() - t, 2), 's')
try:
    import yt_dlp_ejs.yt.solver as solver
    say('ejs lib/core chars', len(solver.lib()), len(solver.core()))
except Exception as e:  # noqa: BLE001
    say('ejs FAIL', repr(e)[:200])

# 安卓版构建时同步的那些共用模块（android/app/build.gradle.kts 的 syncPythonCore）
SHARED = ('core', 'extractors', 'collection', 'bilibili', 'danmaku', 'config', 'explain', 'login_check', 'history',
          'details', 'fastdl', 'fastfd', 'fragfix', 'clip', 'bili_lists', 'core_update', 'app_update', 'gdrive',
          'cloud_guide', 'secure_store', 'runtime_update', 'page_sniff', 'sniffer', 'browser', 'motion_photo',
          'comments', 'comment_page', 'help_guide', 'osutil')
for m in SHARED:
    try:
        __import__('app.' + m)
        say('app ok', m)
    except Exception as e:  # noqa: BLE001
        say('app FAIL', m, repr(e)[:300])

try:
    from app import core
    from app.config import Settings
    from app.history import History
    t = time.time()
    with core.new_ydl(core.base_options(Settings(), core._Logger())):
        pass
    say('core.new_ydl ok', round(time.time() - t, 2), 's')
    History(os.path.join(home, 'history.db'))
    say('history.db ok')
except Exception as e:  # noqa: BLE001
    say('core FAIL', repr(e)[:300])

for url in ('https://www.bilibili.com/video/BV1GJ411x7h7', 'https://vimeo.com/76979871',
            'https://www.youtube.com/watch?v=jNQXAC9IVRw'):
    t = time.time()
    try:
        with yt_dlp.YoutubeDL({'quiet': True, 'no_warnings': True, 'skip_download': True, 'socket_timeout': 20}) as y:
            info = y.extract_info(url, download=False)
        say('parse ok', url, '|', info.get('title'), '| formats', len(info.get('formats') or []), '|',
            round(time.time() - t, 1), 's')
    except Exception as e:  # noqa: BLE001
        say('parse FAIL', url, repr(e)[:300])
say('done')
