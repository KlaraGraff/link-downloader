# macOS 打包配置（apple/macos/package.sh 调用）：.venv/bin/python -m PyInstaller apple/macos/build_mac.spec --noconfirm
# 和 build.spec（Windows）对应：收集的东西一样，多了系统接口库（pyobjc），生成 .app
import json
import os
import re
import sys
from importlib import metadata
from pathlib import Path

import yt_dlp.version
from PyInstaller.utils.hooks import collect_data_files, collect_submodules

REPO = os.path.abspath(os.path.join(SPECPATH, '..', '..'))

with open(os.path.join(REPO, 'app', '__init__.py'), encoding='utf-8') as f:
    VERSION = re.search(r"APP_VERSION = '([^']+)'", f.read()).group(1)

build_dir = os.path.join(REPO, 'build')
os.makedirs(build_dir, exist_ok=True)
with open(os.path.join(build_dir, 'ytdlp_version.txt'), 'w', encoding='utf-8') as f:
    f.write(yt_dlp.version.__version__)
deps = {}
for name in ('curl-cffi', 'websockets', 'requests', 'urllib3', 'certifi', 'brotli', 'mutagen', 'pycryptodomex'):
    try:
        deps[name] = metadata.version(name)
    except metadata.PackageNotFoundError:
        pass
with open(os.path.join(build_dir, 'bundled_deps.json'), 'w', encoding='utf-8') as f:
    json.dump(deps, f)

# 关于页「随包许可原文」读 _MEIPASS/notices 下的 windows.txt 和 common.txt（app/settings_dialog.py），
# 和 build.spec（Windows）带同样两份；打包前先核对它们和 notices/manifest.json 一致
NOTICE_FILES = ('common', 'windows')
sys.path.insert(0, os.path.join(REPO, 'tools'))
import notices  # noqa: E402
notices.check_texts(Path(REPO) / 'notices')

a = Analysis(
    [os.path.join(REPO, 'apple', 'macos', 'main_mac.py')],
    pathex=[REPO],
    hiddenimports=collect_submodules('yt_dlp_ejs') + [
        'certifi', 'curl_cffi', 'zxingcpp', 'Security', 'Quartz', 'AppKit', 'Foundation',
    ],
    datas=[
        (os.path.join(REPO, 'app', 'icon.ico'), 'app'),
        (os.path.join(REPO, 'app', 'fonts'), 'app/fonts'),
        (os.path.join(REPO, 'app', 'xunlei_web.js'), 'app'),
        (os.path.join(REPO, 'apple', 'version.json'), 'apple'),
        (os.path.join(REPO, '使用文档', 'Apple版使用条款与免责声明.md'), '使用文档'),
        (os.path.join(REPO, 'LICENSE'), '.'),
        *[(os.path.join(REPO, 'notices', name + '.txt'), 'notices') for name in NOTICE_FILES],
        (os.path.join(build_dir, 'ytdlp_version.txt'), '.'),
        (os.path.join(build_dir, 'bundled_deps.json'), '.'),
    ] + collect_data_files('yt_dlp_ejs') + collect_data_files('certifi'),
    binaries=[
        (os.path.join(build_dir, 'pan-engine'), '.'),
        (os.path.join(REPO, 'ffmpeg', 'ffmpeg'), 'ffmpeg'),
        (os.path.join(REPO, 'ffmpeg', 'ffprobe'), 'ffmpeg'),
    ],
    excludes=[
        'tkinter', 'unittest', 'pydoc', 'PySide6.QtNetwork', 'PySide6.QtQml', 'PySide6.QtQuick', 'PySide6.QtSql',
        'PySide6.QtTest', 'PySide6.QtXml', 'PySide6.QtOpenGL', 'PySide6.QtPdf', 'PySide6.QtConcurrent',
        'PySide6.QtPrintSupport',
        'mcp', 'pydantic', 'cryptography',      # AI 助手的下载程序只有 Windows 版
    ],
)
pyz = PYZ(a.pure)
exe = EXE(pyz, a.scripts, [], exclude_binaries=True, name='LinkDownloader', console=False, upx=False,
          argv_emulation=False)
coll = COLLECT(exe, a.binaries, a.datas, name='LinkDownloader', upx=False)
TEST_NAME = os.environ.get('LD_TEST_NAME')    # 只有 package.sh 打测试版时才有；LDTestName 见 apple/macos/test_build.py
APP_NAME = TEST_NAME or '链接解析下载器'
app = BUNDLE(
    coll,
    name=APP_NAME + '.app',
    icon=os.path.join(build_dir, 'icon.icns'),
    bundle_identifier='io.github.linkdownloader.mac' + ('.test' if TEST_NAME else ''),
    version=VERSION,
    info_plist={
        **({'LDTestName': TEST_NAME} if TEST_NAME else {}),
        'CFBundleDisplayName': APP_NAME,
        'CFBundleName': APP_NAME,
        # 名字按系统语言显示：中文系统「链接解析下载器」，其他语言「LinkDownloader」（见 apple/macos/resources/*.lproj）
        'CFBundleDevelopmentRegion': 'en',
        'CFBundleLocalizations': ['zh_CN', 'zh-Hans', 'zh-Hant', 'en'],   # 中文系统里「打开」「存储」对话框显示中文
        'LSHasLocalizedDisplayName': True,
        'LSMinimumSystemVersion': '15.0',
        'LSApplicationCategoryType': 'public.app-category.utilities',
        'NSHighResolutionCapable': True,
        'NSRequiresAquaSystemAppearance': False,
        'NSHumanReadableCopyright': 'Copyright © 2026 MoyerZhang-Claude. GPL-3.0. 非官方 Mac 移植版',
    },
)
