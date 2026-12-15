#!/bin/bash
# 打包 macOS 版：生成 dist/链接解析下载器.app 和 dist/LinkDownloader-版本-macos-芯片.dmg
# 先准备好（见 使用文档/Mac版说明.md）：.venv（Python 3.13）、Go、ffmpeg/ 里的 ffmpeg 和 ffprobe
set -euo pipefail
cd "$(dirname "$0")"
PY=.venv/bin/python
GO=${GO:-go}
NAME=链接解析下载器
VER=$(sed -n "s/^APP_VERSION = '\(.*\)'/\1/p" app/__init__.py)
MAC_REL=$(sed -n "s/^MAC_RELEASE = \([0-9][0-9]*\).*/\1/p" app/__init__.py)
[ -n "$VER" ] && [ -n "$MAC_REL" ] || { echo "无法从 app/__init__.py 读取版本号"; exit 1; }
ARCH=$(uname -m)

for f in "$PY" ffmpeg/ffmpeg ffmpeg/ffprobe; do
    [ -x "$f" ] || { echo "缺少 ${f}，见 使用文档/Mac版说明.md"; exit 1; }
done
[[ $(./ffmpeg/ffmpeg -hide_banner -filters 2>/dev/null) == *' ass '* ]] || { echo "这个 ffmpeg 没有 ass 滤镜（libass），做不了弹幕版，换一个"; exit 1; }

echo "编译网盘引擎 …"
(cd pan && "$GO" build -tags nowebtorrent,purego_utp -trimpath -ldflags "-s -w" -o bin/pan-engine ./cmd/pan-engine)

echo "生成图标 …"
rm -rf build dist
mkdir -p build/icon.iconset
# macOS 的图标四周要留空（1024 的画布里图形占 824），不然在程序坞里比别的图标大一圈
QT_QPA_PLATFORM=offscreen "$PY" - <<'PY'
from PySide6.QtCore import QRectF, Qt
from PySide6.QtGui import QGuiApplication, QImage, QPainter
app = QGuiApplication([])
src = QImage('图标设计/星芒落点/图标_1024.png')
assert not src.isNull()
img = QImage(1024, 1024, QImage.Format_ARGB32_Premultiplied)
img.fill(Qt.transparent)
p = QPainter(img)
p.setRenderHints(QPainter.Antialiasing | QPainter.SmoothPixmapTransform)
p.drawImage(QRectF(100, 100, 824, 824), src)
p.end()
for s in (16, 32, 128, 256, 512):
    for k, suffix in ((1, ''), (2, '@2x')):
        out = img.scaled(s * k, s * k, Qt.KeepAspectRatio, Qt.SmoothTransformation)
        assert out.save(f'build/icon.iconset/icon_{s}x{s}{suffix}.png')
PY
iconutil -c icns build/icon.iconset -o build/icon.icns

echo "打包 …"
"$PY" -m PyInstaller build_mac.spec --noconfirm --log-level WARN
rm -rf dist/LinkDownloader
# 本地化的 App 名（InfoPlist.strings），要在签名前放进去
ditto mac_resources "dist/$NAME.app/Contents/Resources"

# 没有苹果开发者证书：用临时签名（Apple 芯片的 Mac 上没有签名的程序不能运行）
codesign --force --deep --sign "${SIGN_ID:--}" "dist/$NAME.app"
codesign --verify --deep --strict "dist/$NAME.app"

echo "生成 DMG …"
mkdir -p build/dmg
ditto "dist/$NAME.app" "build/dmg/$NAME.app"
ln -s /Applications build/dmg/Applications
DMG="dist/LinkDownloader-$VER-mac.$MAC_REL-macos-$ARCH.dmg"
hdiutil create -quiet -volname "$NAME" -srcfolder build/dmg -fs HFS+ -format UDZO -ov "$DMG"
rm -rf build
echo "完成：$DMG"
