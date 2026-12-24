#!/bin/bash
# 打包 macOS 版：生成 dist/链接解析下载器.app 和 dist/LinkDownloader-版本-mac.N-macos-芯片.dmg（N 来自 apple/version.json 的 apple_release）
# 本机打的包默认是测试版：名字是「链接解析下载器 测试版 版本 (N)」，DMG 文件名带 -test，
# 有自己的 Bundle ID、数据文件夹和下载文件夹（见 apple/macos/test_build.py），不碰已安装的正式版。
# GitHub 上打的包和设了 LD_RELEASE_BUILD=1 的用正式名字；sign_and_notarize.sh 只认正式名字。
# 先准备好（见 使用文档/Mac版说明.md）：.venv（Python 3.13）、Go、ffmpeg/ 里的 ffmpeg 和 ffprobe
set -euo pipefail
unset SIGN_ID
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$ROOT_DIR"

PY="${PY:-.venv/bin/python}"
GO="${GO:-go}"
NAME=链接解析下载器
VER=$(sed -n "s/^APP_VERSION = '\(.*\)'/\1/p" app/__init__.py)
APPLE_REL=$("$PY" -c "import json; m=json.load(open('apple/version.json', encoding='utf-8')); print(m.get('apple_release', m.get('mac_release', '')))")
[ -n "$VER" ] && [ -n "$APPLE_REL" ] || { echo "无法读取版本号（app/__init__.py / apple/version.json）"; exit 1; }
suffix=
player_id=io.github.linkdownloader.mac.player
export LD_TEST_NAME=      # build_mac.spec 按它标记测试版，中途失败留下的 .app 也带标记
if [[ "${LD_RELEASE_BUILD:-}" != 1 && "${GITHUB_ACTIONS:-}" != true ]]; then
    LD_TEST_NAME="$NAME 测试版 $VER ($APPLE_REL)"
    NAME=$LD_TEST_NAME
    suffix=-test
    player_id=io.github.linkdownloader.mac.test.player
fi
ARCH=$(uname -m)

for f in "$PY" ffmpeg/ffmpeg ffmpeg/ffprobe; do
    [ -x "$f" ] || { echo "缺少 ${f}，见 使用文档/Mac版说明.md"; exit 1; }
done
[[ $(./ffmpeg/ffmpeg -hide_banner -filters 2>/dev/null) == *' ass '* ]] || { echo "这个 ffmpeg 没有 ass 滤镜（libass），做不了弹幕版，换一个"; exit 1; }

# 构建前清理旧产物，并放 .metadata_never_index 避免 Spotlight / Launchpad 索引构建出的 .app 副本
rm -rf build dist
mkdir -p build/icon.iconset dist
touch build/.metadata_never_index dist/.metadata_never_index

echo "编译网盘引擎 …"
(cd pan && "$GO" build -tags nowebtorrent,purego_utp -trimpath -ldflags "-s -w" -o "$ROOT_DIR/build/pan-engine" ./cmd/pan-engine)

echo "生成图标 …"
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
"$PY" -m PyInstaller apple/macos/build_mac.spec --workpath build --distpath dist --noconfirm --log-level WARN
rm -rf dist/LinkDownloader
echo "编译播放器 …"
player="dist/$NAME.app/Contents/Helpers/LinkPlayer.app"
swift_args=(--package-path "$SCRIPT_DIR/Player" --scratch-path "$ROOT_DIR/build/player"
            --configuration release --arch "$ARCH")
swift build "${swift_args[@]}" --product LinkPlayer
bin=$(swift build "${swift_args[@]}" --show-bin-path)
mkdir -p "$player/Contents/MacOS"
install -m 755 "$bin/LinkPlayer" "$player/Contents/MacOS/LinkPlayer"
install -m 644 "$SCRIPT_DIR/Player/Info.plist" "$player/Contents/Info.plist"

# 关于页的「随包许可原文」从 Contents/Frameworks/notices 读，核对包里有且和 notices/ 一致
LD_MAC_APP="dist/$NAME.app" "$PY" apple/macos/tests/test_mac_bundle.py -q || { echo "应用包校验失败"; exit 1; }
# 本地化的 App 名（InfoPlist.strings），要在签名前放进去
ditto apple/macos/resources "dist/$NAME.app/Contents/Resources"
if [[ -n "$LD_TEST_NAME" ]]; then python3 apple/ci/name_test_build.py "dist/$NAME.app"; fi

# 没有苹果开发者证书：用临时签名（Apple 芯片的 Mac 上没有签名的程序不能运行）
codesign --force --sign - "$player"
codesign --force --deep --sign - "dist/$NAME.app"
codesign --verify --deep --strict "dist/$NAME.app"

codesign --verify --strict -R="identifier \"$player_id\"" "$player"

echo "生成 DMG …"
mkdir -p build/dmg
touch build/dmg/.metadata_never_index
ditto "dist/$NAME.app" "build/dmg/$NAME.app"
ln -s /Applications build/dmg/Applications
DMG="dist/LinkDownloader-$VER-mac.$APPLE_REL-macos-$ARCH$suffix.dmg"
hdiutil create -quiet -volname "$NAME" -srcfolder build/dmg -fs HFS+ -format UDZO -ov "$DMG"
rm -rf build
echo "完成：$DMG"
