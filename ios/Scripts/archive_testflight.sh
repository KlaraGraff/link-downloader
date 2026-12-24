#!/usr/bin/env bash
set -euo pipefail

# Builds and exports a signed TestFlight IPA locally for manual upload by the developer.
# Needs LD_RELEASE_BUILD=1: TestFlight always gets the release name and bundle ID.
# Never uploads automatically (ExportOptions.plist uses destination=export, method=app-store-connect).

if [[ "${LD_RELEASE_BUILD:-}" != 1 ]]; then
  echo "Error: a TestFlight build is a release build. Set LD_RELEASE_BUILD=1 to make one." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/test_build.sh"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"
BUILD_DIR="$IOS_DIR/Build"
DERIVED_DATA="$BUILD_DIR/DerivedData-TestFlight"
ARCHIVE_PATH="$BUILD_DIR/LinkDownloader-TestFlight.xcarchive"
EXPORT_DIR="$BUILD_DIR/TestFlight-Export"
EXPORT_OPTIONS_PLIST="$BUILD_DIR/TestFlight-ExportOptions.plist"
PROJECT_PATH="$IOS_DIR/LinkDownloader.xcodeproj"
BASE_XCCONFIG="$IOS_DIR/Config/Base.xcconfig"
LOCAL_XCCONFIG="$IOS_DIR/Config/Local.xcconfig"

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

APPLE_META_OUT="$(python3 - "$REPO_ROOT/app/__init__.py" "$REPO_ROOT/apple/version.json" <<'PY'
import json, pathlib, re, sys

init_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"^APP_VERSION\s*=\s*['\"]([^'\"]+)['\"]", init_text, re.M)
if not m:
    sys.exit("Error: failed to read APP_VERSION from app/__init__.py")
meta = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
rel = meta.get("ios_build", meta.get("apple_release", meta.get("mac_release")))
if rel is None or int(rel) <= 0:
    sys.exit("Error: invalid ios_build in apple/version.json")
print(m.group(1))
print(int(rel))
PY
)"
APP_VER="$(printf '%s\n' "$APPLE_META_OUT" | sed -n '1p')"
IOS_BUILD="$(printf '%s\n' "$APPLE_META_OUT" | sed -n '2p')"

read_xcconfig_value() {
  local key="$1"
  python3 - "$BASE_XCCONFIG" "$LOCAL_XCCONFIG" "$key" <<'PY'
import os, sys

base_path, local_path, target_key = sys.argv[1], sys.argv[2], sys.argv[3]
values = {}
for path in (base_path, local_path):
    if not os.path.isfile(path):
        continue
    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            line = raw.split("//", 1)[0].strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            values[k.strip()] = v.strip()

print(values.get(target_key, ""))
PY
}

CFG_TEAM_ID="$(read_xcconfig_value DEVELOPMENT_TEAM)"
CFG_BUNDLE_ID="$(read_xcconfig_value APP_BUNDLE_IDENTIFIER)"
CFG_APP_GROUP="$(read_xcconfig_value APP_GROUP_IDENTIFIER)"
CFG_DISPLAY_NAME="$(read_xcconfig_value APP_DISPLAY_NAME)"

TEAM_ID="${TEAM_ID:-${DEVELOPMENT_TEAM:-$CFG_TEAM_ID}}"
BUNDLE_ID="${BUNDLE_ID:-${APP_BUNDLE_IDENTIFIER:-$CFG_BUNDLE_ID}}"
DISPLAY_NAME="${DISPLAY_NAME:-${APP_DISPLAY_NAME:-$CFG_DISPLAY_NAME}}"
require_release_identity

# If BUNDLE_ID was overridden via env while APP_GROUP was not explicitly overridden, derive group.<BUNDLE_ID>.
if [[ -n "${APP_GROUP:-}" ]]; then
  RESOLVED_APP_GROUP="$APP_GROUP"
elif [[ -n "${APP_GROUP_IDENTIFIER:-}" ]]; then
  RESOLVED_APP_GROUP="$APP_GROUP_IDENTIFIER"
elif [[ -n "$BUNDLE_ID" && "$BUNDLE_ID" != "$CFG_BUNDLE_ID" ]]; then
  RESOLVED_APP_GROUP="group.${BUNDLE_ID}"
else
  RESOLVED_APP_GROUP="$CFG_APP_GROUP"
fi

TEAM_ID="${TEAM_ID:-J622D6994N}"
APP_PROFILE="${TESTFLIGHT_APP_PROFILE:-$(read_xcconfig_value TESTFLIGHT_APP_PROFILE)}"
SHARE_PROFILE="${TESTFLIGHT_SHARE_PROFILE:-$(read_xcconfig_value TESTFLIGHT_SHARE_PROFILE)}"
if [[ -z "$APP_PROFILE" || -z "$SHARE_PROFILE" ]]; then
  echo "Error: set TESTFLIGHT_APP_PROFILE and TESTFLIGHT_SHARE_PROFILE to installed App Store profile names or UUIDs in Local.xcconfig or the environment." >&2
  exit 1
fi
SIGNING="$(python3 "$SCRIPT_DIR/testflight_signing.py" "$TEAM_ID" "$BUNDLE_ID" "$RESOLVED_APP_GROUP" "$APP_PROFILE" "$SHARE_PROFILE")"
CERTIFICATE="$(printf '%s\n' "$SIGNING" | sed -n '1p')"
APP_PROFILE="$(printf '%s\n' "$SIGNING" | sed -n '2p')"
SHARE_PROFILE="$(printf '%s\n' "$SIGNING" | sed -n '3p')"

if [[ -z "$BUNDLE_ID" ]]; then
  echo "Error: APP_BUNDLE_IDENTIFIER is empty in Base.xcconfig / Local.xcconfig / env." >&2
  exit 1
fi

if [[ -z "$DISPLAY_NAME" ]]; then
  echo "Error: APP_DISPLAY_NAME is empty in Base.xcconfig / Local.xcconfig / env." >&2
  exit 1
fi

echo "==> TestFlight Archive Configuration"
echo "    Distribution: testflight (App Review 2.5.2 online core update disabled)"
echo "    Version:      ${APP_VER} (CFBundleVersion=${IOS_BUILD})"
echo "    Bundle ID:    $BUNDLE_ID"
echo "    App Group:    $RESOLVED_APP_GROUP"
echo "    Display Name: $DISPLAY_NAME"

echo "==> [1/4] Bootstrapping tooling & Python.xcframework"
"$SCRIPT_DIR/bootstrap.sh"

# Reuse local Nuke / GRDB SwiftPM mirrors when present to avoid slow full-history clones.
NUKE_MIRROR="$BUILD_DIR/cache/Nuke-14.0.0-mirror.git"
NUKE_SPARSE="$BUILD_DIR/cache/Nuke-14.0.0-sparse"
if [[ ! -d "$NUKE_MIRROR/objects" ]]; then
  mkdir -p "$BUILD_DIR/cache"
  if [[ ! -f "$NUKE_SPARSE/Package.swift" || ! -d "$NUKE_SPARSE/Sources/Nuke" ]]; then
    echo "==> Fetching Nuke 14.0.0 Sources via sparse shallow clone"
    rm -rf "$NUKE_SPARSE"
    git clone --depth 1 --branch 14.0.0 --filter=blob:none --sparse \
      https://github.com/kean/Nuke.git "$NUKE_SPARSE"
    (cd "$NUKE_SPARSE" && git sparse-checkout set Sources)
  fi
  NUKE_STAGE="$(mktemp -d "$BUILD_DIR/cache/nuke-stage.XXXXXX")"
  cp "$NUKE_SPARSE/Package.swift" "$NUKE_SPARSE/LICENSE" "$NUKE_STAGE/"
  cp -R "$NUKE_SPARSE/Sources" "$NUKE_STAGE/"
  (
    cd "$NUKE_STAGE"
    git init -q -b main
    git config user.name "LinkDownloader Build"
    git config user.email "build@local"
    git add Package.swift LICENSE Sources
    GIT_AUTHOR_DATE="2026-11-22T00:00:00Z" GIT_COMMITTER_DATE="2026-11-22T00:00:00Z" \
      git commit -q -m "Nuke 14.0.0 source snapshot"
    git tag 14.0.0
  )
  rm -rf "$NUKE_MIRROR"
  git clone --bare -q "$NUKE_STAGE" "$NUKE_MIRROR"
  rm -rf "$NUKE_STAGE"
fi

GIT_REWRITE_IDX=0
export GIT_CONFIG_KEY_0="url.file://${NUKE_MIRROR}.insteadOf"
export GIT_CONFIG_VALUE_0="https://github.com/kean/Nuke.git"
GIT_REWRITE_IDX=1

GRDB_LOCAL_CACHE="$HOME/Library/Caches/org.swift.swiftpm/repositories/GRDB.swift-13fae8ab"
if [[ -d "$GRDB_LOCAL_CACHE/objects" ]] && git --git-dir="$GRDB_LOCAL_CACHE" rev-parse -q --verify refs/tags/v7.12.1 >/dev/null 2>&1; then
  export GIT_CONFIG_KEY_1="url.file://${GRDB_LOCAL_CACHE}.insteadOf"
  export GIT_CONFIG_VALUE_1="https://github.com/groue/GRDB.swift.git"
  GIT_REWRITE_IDX=2
fi
export GIT_CONFIG_COUNT="$GIT_REWRITE_IDX"

echo "==> [2/4] Generating Xcode project via XcodeGen"
xcodegen generate --spec "$IOS_DIR/project.yml" --project "$IOS_DIR"

mkdir -p "$BUILD_DIR" "$DERIVED_DATA"
touch "$BUILD_DIR/.metadata_never_index" "$DERIVED_DATA/.metadata_never_index"
rm -rf "$ARCHIVE_PATH" "$EXPORT_DIR" "$EXPORT_OPTIONS_PLIST"

echo "==> [3/4] Archiving signed TestFlight build (Manual Signing)"
xcodebuild archive \
  -project "$PROJECT_PATH" \
  -scheme LinkDownloader-TestFlight \
  -configuration ReleaseTestFlight \
  -destination "generic/platform=iOS" \
  -archivePath "$ARCHIVE_PATH" \
  -derivedDataPath "$DERIVED_DATA" \
  -packageFingerprintPolicy warn \
  LD_DISTRIBUTION=testflight \
  MARKETING_VERSION="$APP_VER" \
  CURRENT_PROJECT_VERSION="$IOS_BUILD" \
  CODE_SIGN_STYLE=Manual \
  TESTFLIGHT_CERTIFICATE="$CERTIFICATE" \
  TESTFLIGHT_APP_PROFILE="$APP_PROFILE" \
  TESTFLIGHT_SHARE_PROFILE="$SHARE_PROFILE" \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  APP_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
  APP_GROUP_IDENTIFIER="$RESOLVED_APP_GROUP" \
  APP_DISPLAY_NAME="$DISPLAY_NAME"

cat >"$EXPORT_OPTIONS_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>destination</key>
	<string>export</string>
	<key>method</key>
	<string>app-store-connect</string>
	<key>signingStyle</key>
	<string>manual</string>
	<key>signingCertificate</key>
	<string>${CERTIFICATE}</string>
	<key>provisioningProfiles</key>
	<dict>
		<key>${BUNDLE_ID}</key>
		<string>${APP_PROFILE}</string>
		<key>${BUNDLE_ID}.ShareExtension</key>
		<string>${SHARE_PROFILE}</string>
	</dict>
	<key>stripSwiftSymbols</key>
	<true/>
	<key>teamID</key>
	<string>${TEAM_ID}</string>
	<key>uploadSymbols</key>
	<true/>
</dict>
</plist>
EOF

echo "==> [4/4] Exporting IPA for App Store Connect / TestFlight (export only, no upload)"
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$EXPORT_OPTIONS_PLIST"

EXPORTED_IPA="$(find "$EXPORT_DIR" -maxdepth 2 -name '*.ipa' | head -n 1 || true)"
if [[ -z "$EXPORTED_IPA" || ! -f "$EXPORTED_IPA" ]]; then
  echo "Error: expected exported .ipa inside $EXPORT_DIR" >&2
  exit 1
fi

IPA_SIZE_HUMAN="$(du -sh "$EXPORTED_IPA" | awk '{print $1}')"

cat <<EOF

==> TestFlight 导出完成（未执行上传）
    Archive:       $ARCHIVE_PATH
    ExportOptions: $EXPORT_OPTIONS_PLIST
    Exported IPA:  $EXPORTED_IPA ($IPA_SIZE_HUMAN)

下一步请在 Transporter 中手动选择上述 IPA，核对后上传。

完整发布步骤与 5.2.3 审核风险提示见：ios/RELEASE_CHECKLIST.md
EOF
