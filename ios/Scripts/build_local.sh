#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"
BUILD_DIR="$IOS_DIR/Build"
DERIVED_DATA="$BUILD_DIR/DerivedData"
ARCHIVE_PATH="$BUILD_DIR/LinkDownloader.xcarchive"
PROJECT_PATH="$IOS_DIR/LinkDownloader.xcodeproj"

export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

APPLE_META_OUT="$(python3 - "$REPO_ROOT/app/__init__.py" "$REPO_ROOT/apple/version.json" <<'PY'
import json, pathlib, re, sys

init_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"^APP_VERSION\s*=\s*['\"]([^'\"]+)['\"]", init_text, re.M)
if not m:
    sys.exit("Error: failed to read APP_VERSION from app/__init__.py")
meta = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
rel = meta.get("apple_release", meta.get("mac_release", 1))
print(m.group(1))
print(int(rel))
print(int(meta.get("ios_build", rel)))
PY
)"
APP_VER="$(printf '%s\n' "$APPLE_META_OUT" | sed -n '1p')"
APPLE_REL="$(printf '%s\n' "$APPLE_META_OUT" | sed -n '2p')"
IOS_BUILD="$(printf '%s\n' "$APPLE_META_OUT" | sed -n '3p')"
source "$SCRIPT_DIR/test_build.sh"
IPA_PATH="$BUILD_DIR/LinkDownloader-${APP_VER}-ios.${APPLE_REL}${TEST_SUFFIX}-unsigned.ipa"

SKIP_TESTS="${SKIP_TESTS:-0}"
SKIP_ARCHIVE="${SKIP_ARCHIVE:-0}"
SKIP_PAN_BUILD="${SKIP_PAN_BUILD:-0}"
REBUILD_PAN="${REBUILD_PAN:-0}"
DISTRIBUTION="${LD_DISTRIBUTION:-sideload}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    --skip-archive)
      SKIP_ARCHIVE=1
      shift
      ;;
    --skip-pan)
      SKIP_PAN_BUILD=1
      shift
      ;;
    --distribution)
      if [[ $# -lt 2 ]]; then
        echo "Error: --distribution requires an argument (sideload | testflight)" >&2
        exit 2
      fi
      DISTRIBUTION="$2"
      shift 2
      ;;
    --distribution=*)
      DISTRIBUTION="${1#*=}"
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--skip-tests] [--skip-archive] [--skip-pan] [--distribution sideload|testflight]" >&2
      exit 2
      ;;
  esac
done

case "$DISTRIBUTION" in
  sideload)
    BUILD_SCHEME="LinkDownloader"
    DEBUG_CONFIG="Debug"
    RELEASE_CONFIG="Release"
    ;;
  testflight)
    BUILD_SCHEME="LinkDownloader-TestFlight"
    DEBUG_CONFIG="DebugTestFlight"
    RELEASE_CONFIG="ReleaseTestFlight"
    ARCHIVE_PATH="$BUILD_DIR/LinkDownloader-TestFlight-unsigned.xcarchive"
    IPA_PATH="$BUILD_DIR/LinkDownloader-TestFlight${TEST_SUFFIX}-unsigned.ipa"
    ;;
  *)
    echo "Error: unsupported distribution '$DISTRIBUTION' (expected: sideload | testflight)" >&2
    exit 2
    ;;
esac

echo "==> Building distribution variant: $DISTRIBUTION (scheme=$BUILD_SCHEME, debug=$DEBUG_CONFIG, release=$RELEASE_CONFIG)"

echo "==> [1/6] Bootstrapping tooling & Python.xcframework"
"$SCRIPT_DIR/bootstrap.sh"

# Prepare a lightweight single-commit mirror of Nuke 14.0.0 (Sources + Package.swift only, ~250 KB)
# so SwiftPM does not have to clone Nuke's full 40k-object history on slow networks.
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
  echo "==> Creating local Nuke 14.0.0 SwiftPM mirror at $NUKE_MIRROR"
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

# Reuse local GRDB.swift v7.12.1 bare cache if present (avoids re-cloning full history on slow networks).
GRDB_LOCAL_CACHE="$HOME/Library/Caches/org.swift.swiftpm/repositories/GRDB.swift-13fae8ab"
if [[ -d "$GRDB_LOCAL_CACHE/objects" ]] && git --git-dir="$GRDB_LOCAL_CACHE" rev-parse -q --verify refs/tags/v7.12.1 >/dev/null 2>&1; then
  export GIT_CONFIG_KEY_1="url.file://${GRDB_LOCAL_CACHE}.insteadOf"
  export GIT_CONFIG_VALUE_1="https://github.com/groue/GRDB.swift.git"
  GIT_REWRITE_IDX=2
fi
export GIT_CONFIG_COUNT="$GIT_REWRITE_IDX"

echo "==> [2/6] Building Go Pan.xcframework (if WO-04 build_pan.sh is present)"
if [[ "$SKIP_PAN_BUILD" == "1" ]]; then
  echo "Skipping build_pan.sh (SKIP_PAN_BUILD=1)."
elif [[ "$REBUILD_PAN" != "1" && -f "$BUILD_DIR/Pan.xcframework/Info.plist" ]]; then
  echo "Pan.xcframework already built at $BUILD_DIR/Pan.xcframework (set REBUILD_PAN=1 to rebuild)."
elif [[ -x "$SCRIPT_DIR/build_pan.sh" ]]; then
  "$SCRIPT_DIR/build_pan.sh"
elif [[ -f "$SCRIPT_DIR/build_pan.sh" ]]; then
  bash "$SCRIPT_DIR/build_pan.sh"
else
  echo "Note: $SCRIPT_DIR/build_pan.sh not present yet (WO-04 pending); continuing with PanEngine seam."
fi

echo "==> [3/6] Generating Xcode project via XcodeGen"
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

# Shared warm pool (owner rule): reuse an already-Booted iPhone simulator first; boot a new one only if none is booted.
booted = [d for _, d in candidates if d.get("state") == "Booted" and d["name"].startswith("iPhone ")]
shutdown = [d for _, d in candidates if d.get("state") == "Shutdown" and d["name"].startswith("iPhone ")]
pool = booted or shutdown or [d for _, d in candidates if d["name"].startswith("iPhone ")] or [d for _, d in candidates]
print(pool[0]["udid"])
PY
}

SIM_UDID="$(pick_simulator_udid)"
SIM_DEST="platform=iOS Simulator,id=$SIM_UDID"
# Machine-wide budget = 2.0 units (8 quarter-units): Tart VM = 1.0 (4), Simulator = 0.25 (1).
MAX_BUDGET_QUARTERS="${MAX_BUDGET_QUARTERS:-8}"
SIM_WAS_BOOTED=0
if xcrun simctl list devices booted 2>/dev/null | grep -q "$SIM_UDID"; then
  SIM_WAS_BOOTED=1
fi
wait_for_simulator_slot() {
  if [[ "$SIM_WAS_BOOTED" == "1" ]]; then
    return 0
  fi
  local waited=0
  while true; do
    local booted vms used_q
    booted="$(xcrun simctl list devices booted 2>/dev/null | grep -c "(Booted)" || true)"
    vms=0
    if command -v tart >/dev/null 2>&1; then
      vms="$(tart list 2>/dev/null | awk '$NF == "running" { c++ } END { print c+0 }')"
    fi
    used_q=$(( vms * 4 + booted ))
    # At most 2 simulators machine-wide, and the 2.0-unit VM/simulator budget.
    if [[ "$booted" -lt 2 && $(( used_q + 1 )) -le "$MAX_BUDGET_QUARTERS" ]]; then
      return 0
    fi
    if [[ $((waited % 30)) -eq 0 ]]; then
      echo "==> Waiting for machine simulator/VM budget (used=$((used_q / 4)).$(( (used_q % 4) * 25 ))/2.0: vms=$vms, sims=$booted)..." >&2
    fi
    sleep 5
    waited=$((waited + 5))
  done
}
# Do not shut the simulator down afterwards: it stays in the shared warm pool;
# the com.maple.sim-pool LaunchAgent shuts idle simulators down after 15 minutes.
echo "==> Using Simulator destination: $SIM_DEST (was_booted=$SIM_WAS_BOOTED)"

mkdir -p "$BUILD_DIR" "$DERIVED_DATA"
touch "$BUILD_DIR/.metadata_never_index" "$DERIVED_DATA/.metadata_never_index"
# Clean stale simulator .app products before building (preserves Pan/Python xcframeworks, cache, pan, python, TestFlight-Export).
rm -rf "$DERIVED_DATA/Build/Products/${DEBUG_CONFIG}-iphonesimulator/LinkDownloader.app" \
       "$DERIVED_DATA/Build/Products/${DEBUG_CONFIG}-iphonesimulator/ShareExtension.appex"

echo "==> [4/6] Building $BUILD_SCHEME (+ ShareExtension) for iOS Simulator ($DEBUG_CONFIG)"
xcodebuild build \
  -project "$PROJECT_PATH" \
  -scheme "$BUILD_SCHEME" \
  -configuration "$DEBUG_CONFIG" \
  -destination "$SIM_DEST" \
  -derivedDataPath "$DERIVED_DATA" \
  -packageFingerprintPolicy warn \
  LD_DISTRIBUTION="$DISTRIBUTION" \
  CODE_SIGNING_ALLOWED=NO \
  -quiet

if [[ "$SKIP_TESTS" != "1" ]]; then
  wait_for_simulator_slot
  echo "==> [5/6] Running XCTest suite (App [$DISTRIBUTION] + Integration + CoreKit + PanKit + MediaKit)"
  xcodebuild test \
    -project "$PROJECT_PATH" \
    -scheme "$BUILD_SCHEME" \
    -configuration "$DEBUG_CONFIG" \
    -destination "$SIM_DEST" \
    -derivedDataPath "$DERIVED_DATA" \
    -packageFingerprintPolicy warn \
    LD_DISTRIBUTION="$DISTRIBUTION" \
    CODE_SIGNING_ALLOWED=NO

  for pkg in CoreKit PanKit MediaKit; do
    echo "==> Testing local Swift package: $pkg"
    (
      cd "$IOS_DIR/Packages/$pkg"
      xcodebuild test \
        -scheme "$pkg" \
        -destination "$SIM_DEST" \
        -derivedDataPath "$DERIVED_DATA/Packages/$pkg" \
        -packageFingerprintPolicy warn \
        CODE_SIGNING_ALLOWED=NO
    )
  done
else
  echo "==> [5/6] Skipping XCTest suite (SKIP_TESTS=1)"
fi

if [[ "$SKIP_ARCHIVE" != "1" ]]; then
  echo "==> [6/6] Archiving unsigned $RELEASE_CONFIG iOS build & packaging IPA ($DISTRIBUTION)"
  rm -rf "$ARCHIVE_PATH" "$IPA_PATH"
  xcodebuild archive \
    -project "$PROJECT_PATH" \
    -scheme "$BUILD_SCHEME" \
    -configuration "$RELEASE_CONFIG" \
    -destination "generic/platform=iOS" \
    -archivePath "$ARCHIVE_PATH" \
    -derivedDataPath "$DERIVED_DATA" \
    -packageFingerprintPolicy warn \
    LD_DISTRIBUTION="$DISTRIBUTION" \
    MARKETING_VERSION="$APP_VER" \
    CURRENT_PROJECT_VERSION="$IOS_BUILD" \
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
  echo "==> Archive:      $ARCHIVE_PATH ($(du -sh "$ARCHIVE_PATH" | awk '{print $1}'))"
  echo "==> Unsigned IPA: $IPA_PATH ($(du -sh "$IPA_PATH" | awk '{print $1}'))"
else
  echo "==> [6/6] Skipping Release archive (SKIP_ARCHIVE=1)"
fi

echo "==> Local iOS build, tests, and unsigned archive succeeded."
