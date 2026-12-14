#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$IOS_DIR/Build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
ARCHIVE_PATH="$BUILD_DIR/LinkDownloader.xcarchive"
IPA_PATH="$BUILD_DIR/LinkDownloader-unsigned.ipa"
PROJECT_PATH="$IOS_DIR/LinkDownloader.xcodeproj"

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

echo "==> [1/5] Bootstrapping tooling"
"$SCRIPT_DIR/bootstrap.sh"

echo "==> [2/5] Generating Xcode project via XcodeGen"
xcodegen generate --spec "$IOS_DIR/project.yml" --project "$IOS_DIR"

pick_simulator_udid() {
  if [[ -n "${SIMULATOR_UDID:-}" ]]; then
    echo "$SIMULATOR_UDID"
    return 0
  fi

  python3 - "${SIMULATOR_NAME:-}" <<'PY'
import json, subprocess, sys

preferred_name = sys.argv[1]
raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"], text=True)
data = json.loads(raw)

candidates = []
for runtime, devices in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for d in devices:
        if not d.get("isAvailable", False):
            continue
        name = d.get("name", "")
        if "iPhone" not in name:
            continue
        candidates.append((runtime, d))

if not candidates:
    sys.exit("No available iPhone simulator found.")

if preferred_name:
    for _, d in candidates:
        if d["name"] == preferred_name:
            print(d["udid"])
            sys.exit(0)

# Prefer a clean Shutdown simulator (avoid hijacking an already-Booted simulator used elsewhere)
shutdown = [d for _, d in candidates if d.get("state") == "Shutdown" and d["name"].startswith("iPhone ")]
pool = shutdown or [d for _, d in candidates if d["name"].startswith("iPhone ")] or [d for _, d in candidates]
print(pool[0]["udid"])
PY
}

SIM_UDID="$(pick_simulator_udid)"
SIM_DEST="platform=iOS Simulator,id=$SIM_UDID"
echo "==> Using Simulator destination: $SIM_DEST"

mkdir -p "$BUILD_DIR"

echo "==> [3/5] Building LinkDownloader for iOS Simulator"
xcodebuild build \
  -project "$PROJECT_PATH" \
  -scheme LinkDownloader \
  -configuration Debug \
  -destination "$SIM_DEST" \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  -quiet

echo "==> [4/5] Running XCTest suite (App + CoreKit + PanKit + MediaKit)"
xcodebuild test \
  -project "$PROJECT_PATH" \
  -scheme LinkDownloader \
  -configuration Debug \
  -destination "$SIM_DEST" \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO

for pkg in CoreKit PanKit MediaKit; do
  echo "==> Testing local Swift package: $pkg"
  (
    cd "$IOS_DIR/Packages/$pkg"
    xcodebuild test \
      -scheme "$pkg" \
      -destination "$SIM_DEST" \
      -derivedDataPath "$DERIVED_DATA/Packages/$pkg" \
      CODE_SIGNING_ALLOWED=NO
  )
done

echo "==> [5/5] Archiving unsigned iOS build"
rm -rf "$ARCHIVE_PATH" "$IPA_PATH"
xcodebuild archive \
  -project "$PROJECT_PATH" \
  -scheme LinkDownloader \
  -configuration Release \
  -destination "generic/platform=iOS" \
  -archivePath "$ARCHIVE_PATH" \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  -quiet

APP_BUNDLE="$ARCHIVE_PATH/Products/Applications/LinkDownloader.app"
if [[ -d "$APP_BUNDLE" ]]; then
  TMP_PAYLOAD="$BUILD_DIR/ipa-payload"
  rm -rf "$TMP_PAYLOAD"
  mkdir -p "$TMP_PAYLOAD/Payload"
  cp -R "$APP_BUNDLE" "$TMP_PAYLOAD/Payload/"
  (cd "$TMP_PAYLOAD" && zip -qry "$IPA_PATH" Payload)
  rm -rf "$TMP_PAYLOAD"
  echo "==> Packaged unsigned IPA: $IPA_PATH"
fi

echo "==> Local iOS build, tests, and unsigned archive succeeded."
