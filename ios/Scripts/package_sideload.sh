#!/usr/bin/env bash
set -euo pipefail

# Builds the unsigned sideload IPA (LD_DISTRIBUTION=sideload) locally with the
# combined Apple release filename (LinkDownloader-<ver>-ios.<N>-unsigned.ipa)
# and updates ios/altstore-source.json via apple/release/update_altstore_source.py
# while preserving older release entries.
# A local run makes a test build, which never touches altstore-source.json (see test_build.sh).
# Local only: never publishes a GitHub Release or uploads anything.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"
BUILD_DIR="$IOS_DIR/Build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
ARCHIVE_PATH="$BUILD_DIR/LinkDownloader.xcarchive"
PROJECT_PATH="$IOS_DIR/LinkDownloader.xcodeproj"
BASE_XCCONFIG="$IOS_DIR/Config/Base.xcconfig"
LOCAL_XCCONFIG="$IOS_DIR/Config/Local.xcconfig"
ALTSTORE_JSON="$IOS_DIR/altstore-source.json"
ALTSTORE_UPDATER="$REPO_ROOT/apple/release/update_altstore_source.py"
VERSION_JSON="$REPO_ROOT/apple/version.json"
APP_INIT="$REPO_ROOT/app/__init__.py"

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

APPLE_META_OUT="$(python3 - "$APP_INIT" "$VERSION_JSON" <<'PY'
import json, pathlib, re, sys

init_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"^APP_VERSION\s*=\s*['\"]([^'\"]+)['\"]", init_text, re.M)
if not m:
    sys.exit("Error: failed to read APP_VERSION from app/__init__.py")
meta = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
rel = meta.get("apple_release", meta.get("mac_release"))
if rel is None or int(rel) <= 0:
    sys.exit("Error: invalid apple_release in apple/version.json")
repo = str(meta.get("fork_repo") or "KlaraGraff/link-downloader")
print(m.group(1))
print(int(rel))
print(repo)
print(int(meta.get("ios_build", rel)))
PY
)"
APP_VER="$(printf '%s\n' "$APPLE_META_OUT" | sed -n '1p')"
APPLE_REL="$(printf '%s\n' "$APPLE_META_OUT" | sed -n '2p')"
IOS_BUILD="$(printf '%s\n' "$APPLE_META_OUT" | sed -n '4p')"
FORK_REPO="$(printf '%s\n' "$APPLE_META_OUT" | sed -n '3p')"
source "$SCRIPT_DIR/test_build.sh"
IPA_NAME="LinkDownloader-${APP_VER}-ios.${APPLE_REL}${TEST_SUFFIX}-unsigned.ipa"
IPA_PATH="$BUILD_DIR/$IPA_NAME"

UPDATE_SOURCE=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-update-source)
      UPDATE_SOURCE=0
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--no-update-source]" >&2
      exit 2
      ;;
  esac
done

if [[ -n "$TEST_SUFFIX" ]]; then UPDATE_SOURCE=0; fi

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

CFG_BUNDLE_ID="$(read_xcconfig_value APP_BUNDLE_IDENTIFIER)"
CFG_APP_GROUP="$(read_xcconfig_value APP_GROUP_IDENTIFIER)"
CFG_DISPLAY_NAME="$(read_xcconfig_value APP_DISPLAY_NAME)"

BUNDLE_ID="${BUNDLE_ID:-${APP_BUNDLE_IDENTIFIER:-$CFG_BUNDLE_ID}}"
DISPLAY_NAME="${DISPLAY_NAME:-${APP_DISPLAY_NAME:-$CFG_DISPLAY_NAME}}"
require_release_identity
if [[ -n "${APP_GROUP:-}" ]]; then
  RESOLVED_APP_GROUP="$APP_GROUP"
elif [[ -n "${APP_GROUP_IDENTIFIER:-}" ]]; then
  RESOLVED_APP_GROUP="$APP_GROUP_IDENTIFIER"
elif [[ -n "$BUNDLE_ID" && "$BUNDLE_ID" != "$CFG_BUNDLE_ID" ]]; then
  RESOLVED_APP_GROUP="group.${BUNDLE_ID}"
else
  RESOLVED_APP_GROUP="$CFG_APP_GROUP"
fi

echo "==> Sideload Unsigned Package Configuration"
echo "    Distribution: sideload"
echo "    Release:      v${APP_VER}-apple.${APPLE_REL} (CFBundleVersion=${IOS_BUILD})"
echo "    IPA Name:     $IPA_NAME"
echo "    Bundle ID:    $BUNDLE_ID"
echo "    App Group:    $RESOLVED_APP_GROUP"
echo "    Display Name: $DISPLAY_NAME"

echo "==> [1/4] Bootstrapping tooling & Python.xcframework"
"$SCRIPT_DIR/bootstrap.sh"

# Reuse local Nuke / GRDB SwiftPM mirrors when present.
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
rm -rf "$ARCHIVE_PATH" "$IPA_PATH" "$BUILD_DIR/LinkDownloader-unsigned.ipa"

echo "==> [3/4] Archiving unsigned sideload Release build"
xcodebuild archive \
  -project "$PROJECT_PATH" \
  -scheme LinkDownloader \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -archivePath "$ARCHIVE_PATH" \
  -derivedDataPath "$DERIVED_DATA" \
  -packageFingerprintPolicy warn \
  LD_DISTRIBUTION=sideload \
  MARKETING_VERSION="$APP_VER" \
  CURRENT_PROJECT_VERSION="$IOS_BUILD" \
  APP_BUNDLE_IDENTIFIER="$BUNDLE_ID" \
  APP_GROUP_IDENTIFIER="$RESOLVED_APP_GROUP" \
  APP_DISPLAY_NAME="$DISPLAY_NAME" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  -quiet

APP_BUNDLE="$ARCHIVE_PATH/Products/Applications/LinkDownloader.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "Error: expected archived app bundle at $APP_BUNDLE" >&2
  exit 1
fi

mark_test_build "$APP_BUNDLE"

echo "==> [4/4] Packaging unsigned IPA"
TMP_PAYLOAD="$BUILD_DIR/ipa-payload"
rm -rf "$TMP_PAYLOAD"
mkdir -p "$TMP_PAYLOAD/Payload"
cp -R "$APP_BUNDLE" "$TMP_PAYLOAD/Payload/"
(cd "$TMP_PAYLOAD" && zip -qry "$IPA_PATH" Payload)
rm -rf "$TMP_PAYLOAD"

if [[ ! -f "$IPA_PATH" ]]; then
  echo "Error: failed to produce unsigned IPA at $IPA_PATH" >&2
  exit 1
fi

IPA_BYTES="$(stat -f%z "$IPA_PATH")"
IPA_HUMAN="$(du -sh "$IPA_PATH" | awk '{print $1}')"

if [[ "$UPDATE_SOURCE" == "1" && -f "$ALTSTORE_JSON" ]]; then
  echo "==> Updating $ALTSTORE_JSON for v${APP_VER}-apple.${APPLE_REL} ($IPA_BYTES bytes)"
  python3 "$ALTSTORE_UPDATER" \
    --source "$ALTSTORE_JSON" \
    --version-json "$VERSION_JSON" \
    --plist "$APP_BUNDLE/Info.plist" \
    --version "$APP_VER" \
    --apple-release "$APPLE_REL" \
    --repo "$FORK_REPO" \
    --size "$IPA_BYTES"
fi

echo "==> Sideload archive:      $ARCHIVE_PATH ($(du -sh "$ARCHIVE_PATH" | awk '{print $1}'))"
echo "==> Sideload unsigned IPA: $IPA_PATH ($IPA_HUMAN, $IPA_BYTES bytes)"
