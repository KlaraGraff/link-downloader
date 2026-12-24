#!/bin/bash
# 使用 Apple Developer ID 对 macOS 版进行签名、重新打包 DMG、公证并装订票据
# 用法：LD_RELEASE_BUILD=1 SIGN_ID='Developer ID Application: 名称 (TEAMID)' apple/macos/sign_and_notarize.sh
set +x
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
ENTITLEMENTS="$SCRIPT_DIR/entitlements.plist"

if [[ "${LD_RELEASE_BUILD:-}" != 1 && "${GITHUB_ACTIONS:-}" != true ]]; then
    echo "本机签名发布要先设 LD_RELEASE_BUILD=1，打包（package.sh）和签名都要设。没设时打出来的是测试版，不能发布。" >&2
    exit 1
fi

SIGN_ID="${SIGN_ID:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-linkdownloader-notary}"

if [ -z "$SIGN_ID" ]; then
    echo "缺少环境变量 SIGN_ID（Developer ID Application 签名证书名称）。"
    echo ""
    echo "1. 查看本机可用的代码签名证书："
    echo "   security find-identity -v -p codesigning"
    echo ""
    echo "2. 首次公证前，在钥匙串中保存公证凭据（会提示输入 App 专用密码）："
    echo "   xcrun notarytool store-credentials linkdownloader-notary --apple-id <email> --team-id <TEAMID>"
    echo ""
    echo "3. 设置 SIGN_ID 后重新运行本脚本："
    echo "   LD_RELEASE_BUILD=1 SIGN_ID='Developer ID Application: 名称 (TEAMID)' apple/macos/sign_and_notarize.sh"
    exit 1
fi

[[ $# == 0 ]] || { echo "Only the packaged app in dist can be signed" >&2; exit 1; }
APP_PATH="$ROOT_DIR/dist/链接解析下载器.app"
cd "$ROOT_DIR"

if [ ! -d "$APP_PATH/Contents" ]; then
    echo "找不到应用包：${APP_PATH}（请先运行 LD_RELEASE_BUILD=1 ./apple/macos/package.sh）"
    exit 1
fi

if [ ! -f "$ENTITLEMENTS" ]; then
    echo "找不到权限配置文件：${ENTITLEMENTS}"
    exit 1
fi

VER=$(sed -n "s/^APP_VERSION = '\(.*\)'/\1/p" app/__init__.py)
APPLE_REL=$(python3 -c "import json; m=json.load(open('apple/version.json', encoding='utf-8')); print(m.get('apple_release', m.get('mac_release', '')))")
if [ -z "$VER" ] || [ -z "$APPLE_REL" ]; then
    echo "无法从 app/__init__.py / apple/version.json 读取版本号"
    exit 1
fi
ARCH=$(uname -m)
APP_NAME=$(basename "$APP_PATH")
VOL_NAME="${APP_NAME%.app}"

[[ $VER =~ ^[0-9]+(\.[0-9]+)+$ && $APPLE_REL =~ ^[0-9]+$ && $ARCH =~ ^[a-zA-Z0-9_]+$ ]] || exit 1
OUTPUT="dist/LinkDownloader-$VER-mac.$APPLE_REL-macos-$ARCH.dmg"

# PyInstaller frameworks use internal symlinks. Reject links out of the bundle,
# hard-linked binaries and substituted staging directories before codesign.
python3 - "$APP_PATH" "$OUTPUT" <<'PYTHON'
import os, plistlib, stat, sys
from pathlib import Path

app, dmg = map(Path, sys.argv[1:])


def check(path, kind):
    info = path.lstat()
    if (not kind(info.st_mode) or info.st_uid != os.getuid()
            or (kind == stat.S_ISREG and info.st_nlink != 1)):
        raise SystemExit(f"Unsafe release artifact: {path}")


def abort(error):
    raise error


for directory in (app.parent, app, app / "Contents"):
    check(directory, stat.S_ISDIR)
main_info = app / "Contents/Info.plist"
check(main_info, stat.S_ISREG)
main_info = plistlib.loads(main_info.read_bytes())
if "LDTestName" in main_info or main_info["CFBundleIdentifier"] != "io.github.linkdownloader.mac":
    raise SystemExit("This is a test build, it can't be released")
helpers = app / "Contents/Helpers"
player = helpers / "LinkPlayer.app"
contents = player / "Contents"
for directory in (helpers, player, contents, contents / "MacOS"):
    check(directory, stat.S_ISDIR)
binary = contents / "MacOS/LinkPlayer"
info = contents / "Info.plist"
check(binary, stat.S_ISREG)
check(info, stat.S_ISREG)
if (not os.access(binary, os.X_OK)
        or plistlib.loads(info.read_bytes()) != plistlib.loads(Path("apple/macos/Player/Info.plist").read_bytes())):
    raise SystemExit("Invalid LinkPlayer bundle")

if dmg.exists() or dmg.is_symlink():
    check(dmg, stat.S_ISREG)

for root, dirs, files in os.walk(app, onerror=abort):
    for name in dirs + files:
        path = Path(root, name)
        if path.is_symlink():
            if path.is_relative_to(player) or not path.resolve(strict=True).is_relative_to(app):
                raise SystemExit(f"External bundle link: {path}")
        else:
            check(path, stat.S_ISDIR if path.is_dir() else stat.S_ISREG)
PYTHON

TMP_DIR=$(mktemp -d "$ROOT_DIR/dist/.release.XXXXXXXX")
mount="$TMP_DIR/mounted"
mounted=0
device=""

# Another process can hold the image for a moment. The first attempt may unmount
# the volume but fail to eject the disk; the mount path is gone by then, so use
# the device. A failed attempt counts as closed only if hdiutil no longer lists it.
detach_image() {
    local attempt rc info
    for attempt in 1 2 3 4 5 6; do
        if hdiutil detach "$device"; then
            return 0
        else
            rc=$?
        fi
        if [[ $device == /dev/* ]] && info=$(hdiutil info) && [[ $info != *"$device"* ]]; then
            echo "Disk image is already closed: $device" >&2
            return 0
        fi
        echo "Disk image still open ($rc) after attempt $attempt of 6: $device" >&2
        if [[ $attempt != 6 ]]; then sleep "$((attempt * 2))"; fi
    done
    echo "Could not close the disk image: $device" >&2
    return "$rc"
}

cleanup() {
    if [[ $mounted == 1 ]]; then
        detach_image || exit 1
    fi
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# CI keeps both credentials in one isolated keychain. Local callers use the default.
keychain_args=()
if [[ -n "${SIGNING_KEYCHAIN:-}" ]]; then
    keychain_args=(--keychain "$SIGNING_KEYCHAIN")
fi

# Fail closed on any additional diagnostic, even on the same line.
only_missing_timestamp() {
    local line seen=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$1: A timestamp was expected but was not found."|"A timestamp was expected but was not found.") seen=1 ;;
            "$1: replacing existing signature"|"") ;;
            *) return 1 ;;
        esac
    done < "$TMP_DIR/codesign.err"
    [[ $seen == 1 ]]
}

checked() {
    local operation=$1 target=$2 rc
    shift 2
    "$@" || {
        rc=$?
        echo "$operation failed ($rc): $target" >&2
        return "$rc"
    }
}

# A missing timestamp can be transient. Retry only the affected signature, never
# drop --timestamp or rerun notarization. Keep stderr for other failures.
timestamp_sign() {
    local attempt rc
    for attempt in 1 2 3; do
        if codesign --force --timestamp "$@" 2>"$TMP_DIR/codesign.err"; then
            cat "$TMP_DIR/codesign.err" >&2
            return 0
        else
            rc=$?
        fi
        cat "$TMP_DIR/codesign.err" >&2
        echo "codesign failed ($rc): ${!#}" >&2
        if [[ $attempt == 3 ]] || ! only_missing_timestamp "${!#}"; then
            return "$rc"
        fi
        echo "Retrying timestamped signature after attempt $attempt" >&2
        sleep "$attempt"
    done
}

player_path=Contents/Helpers/LinkPlayer.app
sign_item() {
    local permissions=()
    case "$1" in
        "$APP_PATH/$player_path"|"$APP_PATH/$player_path/"*) ;;
        *) permissions=(--entitlements "$ENTITLEMENTS") ;;
    esac
    timestamp_sign --options runtime ${permissions[@]+"${permissions[@]}"} \
        --sign "$SIGN_ID" ${keychain_args[@]+"${keychain_args[@]}"} \
        "$1"
}

echo "由内向外签名 Mach-O 与动态库 …"
while IFS= read -r -d '' f; do
    should_sign=0
    case "$f" in
        *.dylib|*.so)
            should_sign=1
            ;;
        *)
            file_desc=$(file -b -- "$f" 2>/dev/null || true)
            case "$file_desc" in
                *Mach-O*) should_sign=1 ;;
            esac
            ;;
    esac
    if [ "$should_sign" -eq 1 ]; then
        sign_item "$f"
    fi
done < <(find "$APP_PATH/Contents" -depth -type f -print0)

# 若包含嵌套的 framework 或子应用包，按由深到浅顺序逐一签名
while IFS= read -r -d '' bundle; do
    case "$bundle" in
        *.framework)
            if [ -f "$bundle/Resources/Info.plist" ] \
                || [ -f "$bundle/Versions/Current/Resources/Info.plist" ] \
                || [ -f "$bundle/Versions/A/Resources/Info.plist" ]; then
                sign_item "$bundle"
            fi
            ;;
        *.app|*.xpc)
            if [ -f "$bundle/Contents/Info.plist" ]; then
                sign_item "$bundle"
            fi
            ;;
    esac
done < <(find "$APP_PATH/Contents" -depth -type d \( -name '*.framework' -o -name '*.app' -o -name '*.xpc' \) -print0)

echo "签名应用包：${APP_PATH} …"
sign_item "$APP_PATH"

verify_app() {
    checked "codesign deep verification" "$1" codesign --verify --deep --strict --verbose=2 "$1"
    python3 - "$1" "$player_path" "$ENTITLEMENTS" <<'PYTHON'
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path

app, player, entitlements = map(Path, sys.argv[1:])
team = os.environ.get("APPLE_TEAM_ID")
for target, expected in [(app, plistlib.loads(entitlements.read_bytes())), (app / player, {})]:
    result = subprocess.run(["codesign", "-dv", "--verbose=4", target],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=True)
    lines = result.stdout.splitlines()
    teams = [line.split("=", 1)[1] for line in lines if line.startswith("TeamIdentifier=")]
    if len(teams) != 1 or teams[0] in ("", "not set"):
        raise SystemExit(f"Missing signing team: {target}")
    if team is None:
        team = teams[0]
    if (teams != [team]
            or not any(line.startswith("Authority=Developer ID Application: ") for line in lines)
            or not any(re.search(r"^CodeDirectory .*flags=.*\(.*\bruntime\b", line) for line in lines)
            or not any(re.fullmatch(r"Timestamp=.+", line) for line in lines)):
        raise SystemExit(f"Wrong team, certificate, runtime or timestamp: {target}")
    if target != app and "Identifier=io.github.linkdownloader.mac.player" not in lines:
        raise SystemExit(f"Wrong player identifier: {target}")
    data = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", target])
    actual = plistlib.loads(data) if data else {}
    if actual != expected:
        raise SystemExit(f"Unexpected entitlements: {target}")
PYTHON
}
verify_app "$APP_PATH"

echo "重新生成 DMG …"
mkdir "$TMP_DIR/dmg"
touch "$TMP_DIR/dmg/.metadata_never_index"
ditto "$APP_PATH" "$TMP_DIR/dmg/$APP_NAME"
ln -s /Applications "$TMP_DIR/dmg/Applications"
DMG="$TMP_DIR/${OUTPUT##*/}"
hdiutil create -quiet -volname "$VOL_NAME" -srcfolder "$TMP_DIR/dmg" -fs HFS+ -format UDZO -ov "$DMG"

echo "签名 DMG …"
timestamp_sign --sign "$SIGN_ID" ${keychain_args[@]+"${keychain_args[@]}"} "$DMG"

echo "提交 Apple 公证（使用钥匙串凭据：${NOTARY_PROFILE}）…"
NOTARY_OUT="$TMP_DIR/notary.log"
set +e
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" ${keychain_args[@]+"${keychain_args[@]}"} --wait 2>&1 | tee "$NOTARY_OUT"
NOTARY_RC=${PIPESTATUS[0]}
set -e

SUBMISSION_ID=$(awk '/^[[:space:]]*id:[[:space:]]*/ { id=$2 } END { print id }' "$NOTARY_OUT")
NOTARY_STATUS=$(awk '/^[[:space:]]*status:[[:space:]]*/ { st=$2 } END { print st }' "$NOTARY_OUT")

if [ "$NOTARY_RC" -ne 0 ] || [ "$NOTARY_STATUS" != "Accepted" ]; then
    echo ""
    echo "公证失败（退出码：${NOTARY_RC}，状态：${NOTARY_STATUS:-未知}）。"
    echo "运行以下命令查看 Apple 公证详细日志："
    echo "  xcrun notarytool log ${SUBMISSION_ID:-<id>} --keychain-profile \"$NOTARY_PROFILE\""
    if [[ -n "${SIGNING_KEYCHAIN:-}" ]]; then exit 42; fi
    exit 1
fi

echo "装订公证票据到 DMG …"
checked "stapler staple" "$DMG" xcrun stapler staple "$DMG"
checked "stapler validate" "$DMG" xcrun stapler validate "$DMG"

echo "校验 Gatekeeper 签名评估 …"
checked "spctl assessment" "$DMG" spctl -a -t open --context context:primary-signature -vv "$DMG"

# Check an installed copy, independently of the source used to build the image.
mkdir "$mount"
attached=$(hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$DMG")
mounted=1
echo "$attached"
# The whole disk, such as /dev/disk5, is listed before its partitions.
device=$(awk '$1 ~ /^\/dev\/disk[0-9]+$/ { print $1; exit }' <<< "$attached")
device=${device:-$mount}
ditto "$mount/$APP_NAME" "$TMP_DIR/$APP_NAME"
detach_image
mounted=0
verify_app "$TMP_DIR/$APP_NAME"

mv -f "$DMG" "$OUTPUT"
echo "完成：$OUTPUT"
