#!/bin/bash
# 使用 Apple Developer ID 对 macOS 版进行签名、重新打包 DMG、公证并装订票据
# 用法：SIGN_ID='Developer ID Application: 名称 (TEAMID)' apple/macos/sign_and_notarize.sh [dist/链接解析下载器.app]
set +x
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENTITLEMENTS="$SCRIPT_DIR/entitlements.plist"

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
    echo "   SIGN_ID='Developer ID Application: 名称 (TEAMID)' apple/macos/sign_and_notarize.sh"
    exit 1
fi

if [ $# -ge 1 ]; then
    case "$1" in
        /*) APP_PATH="$1" ;;
        *)
            if [ -e "$1" ]; then
                APP_PATH="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
            else
                APP_PATH="$ROOT_DIR/$1"
            fi
            ;;
    esac
else
    APP_PATH="$ROOT_DIR/dist/链接解析下载器.app"
fi
APP_PATH="${APP_PATH%/}"

cd "$ROOT_DIR"

if [ ! -d "$APP_PATH/Contents" ]; then
    echo "找不到应用包：${APP_PATH}（请先运行 ./apple/macos/package.sh）"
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

TMP_DIR=$(mktemp -d)
cleanup() {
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

sign_item() {
    timestamp_sign --options runtime \
        --entitlements "$ENTITLEMENTS" \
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

echo "校验应用签名 …"
checked "codesign deep verification" "$APP_PATH" codesign --verify --deep --strict --verbose=2 "$APP_PATH"

echo "重新生成 DMG …"
mkdir -p dist "$TMP_DIR/dmg"
touch dist/.metadata_never_index "$TMP_DIR/dmg/.metadata_never_index"
ditto "$APP_PATH" "$TMP_DIR/dmg/$APP_NAME"
ln -s /Applications "$TMP_DIR/dmg/Applications"
DMG="dist/LinkDownloader-$VER-mac.$APPLE_REL-macos-$ARCH.dmg"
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

echo "完成：$DMG"
