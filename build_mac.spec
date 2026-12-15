# macOS 打包配置（打包-mac.sh 调用）：.venv/bin/python -m PyInstaller build_mac.spec --noconfirm
# 和 build.spec（Windows）对应：收集的东西一样，多了系统接口库（pyobjc），生成 .app
import json
import os
import re
from importlib import metadata

import yt_dlp.version
from PyInstaller.utils.hooks import collect_data_files, collect_submodules

with open('app/__init__.py', encoding='utf-8') as f:
    VERSION = re.search(r"APP_VERSION = '([^']+)'", f.read()).group(1)

os.makedirs('build', exist_ok=True)
with open('build/ytdlp_version.txt', 'w', encoding='utf-8') as f:
    f.write(yt_dlp.version.__version__)
deps = {}
for name in ('curl-cffi', 'websockets', 'requests', 'urllib3', 'certifi', 'brotli', 'mutagen', 'pycryptodomex'):
    try:
        deps[name] = metadata.version(name)
    except metadata.PackageNotFoundError:
        pass
with open('build/bundled_deps.json', 'w', encoding='utf-8') as f:
    json.dump(deps, f)

a = Analysis(
    ['main.py'], pathex=['.'],
    hiddenimports=collect_submodules('yt_dlp_ejs') + ['certifi', 'curl_cffi', 'zxingcpp', 'Security', 'Quartz', 'AppKit', 'Foundation'],
    datas=[('app/icon.ico', 'app'), ('app/fonts', 'app/fonts'), ('LICENSE', '.'), ('build/ytdlp_version.txt', '.'),
           ('build/bundled_deps.json', '.')] + collect_data_files('yt_dlp_ejs') + collect_data_files('certifi'),
    binaries=[('pan/bin/pan-engine', '.'), ('ffmpeg/ffmpeg', 'ffmpeg'), ('ffmpeg/ffprobe', 'ffmpeg')],
    excludes=['tkinter', 'unittest', 'pydoc', 'PySide6.QtNetwork', 'PySide6.QtQml', 'PySide6.QtQuick', 'PySide6.QtSql',
              'PySide6.QtTest', 'PySide6.QtXml', 'PySide6.QtOpenGL', 'PySide6.QtPdf', 'PySide6.QtConcurrent',
              'PySide6.QtPrintSupport'])
pyz = PYZ(a.pure)
exe = EXE(pyz, a.scripts, [], exclude_binaries=True, name='LinkDownloader', console=False, upx=False,
          argv_emulation=False)
coll = COLLECT(exe, a.binaries, a.datas, name='LinkDownloader', upx=False)
app = BUNDLE(
    coll, name='链接解析下载器.app', icon='build/icon.icns', bundle_identifier='io.github.linkdownloader.mac',
    version=VERSION,
    info_plist={
        'CFBundleDisplayName': '链接解析下载器',
        'CFBundleName': '链接解析下载器',
        # 名字按系统语言显示：中文系统「链接解析下载器」，其他语言「LinkDownloader」（见 mac_resources/*.lproj）
        'CFBundleDevelopmentRegion': 'en',
        'CFBundleLocalizations': ['zh_CN', 'zh-Hans', 'zh-Hant', 'en'],   # 中文系统里「打开」「存储」对话框显示中文
        'LSHasLocalizedDisplayName': True,
        'LSMinimumSystemVersion': '15.0',
        'LSApplicationCategoryType': 'public.app-category.utilities',
        'NSHighResolutionCapable': True,
        'NSRequiresAquaSystemAppearance': False,
        'NSHumanReadableCopyright': 'Copyright © 2026 MoyerZhang-Claude. GPL-3.0. 非官方 Mac 移植版',
    })
