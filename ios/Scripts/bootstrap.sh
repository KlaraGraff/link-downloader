#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

find_xcodegen() {
  if command -v xcodegen >/dev/null 2>&1; then
    command -v xcodegen
    return 0
  fi
  for candidate in /opt/homebrew/bin/xcodegen /usr/local/bin/xcodegen; do
    if [[ -x "$candidate" ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

if ! XCODEGEN_BIN="$(find_xcodegen)"; then
  echo "Error: xcodegen is not installed or not in PATH." >&2
  echo "Install it manually with:" >&2
  echo "  brew install xcodegen" >&2
  exit 1
fi

echo "Found xcodegen: $XCODEGEN_BIN ($("$XCODEGEN_BIN" --version))"

if [[ ! -f "$IOS_DIR/Config/Local.xcconfig" ]]; then
  echo "Note: $IOS_DIR/Config/Local.xcconfig not found; using defaults from Base.xcconfig."
  echo "      Copy Config/Local.xcconfig.example -> Config/Local.xcconfig to override Bundle ID / Team."
fi

# ---------------------------------------------------------------------------
# Embedded CPython 3.13 (BeeWare Python-Apple-support Python.xcframework)
# ---------------------------------------------------------------------------
PYIOS_VERSION="3.13-b19"
PYIOS_FILENAME="Python-3.13-iOS-support.b19.tar.gz"
PYIOS_URL="https://github.com/beeware/Python-Apple-support/releases/download/${PYIOS_VERSION}/${PYIOS_FILENAME}"
PYIOS_SHA256="f1d27dc103e12726381d23e564dca490ebd5ded1ef3d207dce8cdd2deff1dbb7"

BUILD_DIR="$IOS_DIR/Build"
CACHE_DIR="$BUILD_DIR/cache"
mkdir -p "$BUILD_DIR"
touch "$BUILD_DIR/.metadata_never_index"
TARBALL="$CACHE_DIR/$PYIOS_FILENAME"
XCFRAMEWORK_DIR="$BUILD_DIR/Python.xcframework"
MARKER_FILE="$XCFRAMEWORK_DIR/.beeware-sha256"

sha256_of() {
  shasum -a 256 "$1" | awk '{print $1}'
}

if [[ -f "$XCFRAMEWORK_DIR/Info.plist" && -f "$MARKER_FILE" ]] && [[ "$(cat "$MARKER_FILE")" == "$PYIOS_SHA256" ]]; then
  echo "Python.xcframework (${PYIOS_VERSION}) already installed at $XCFRAMEWORK_DIR"
else
  mkdir -p "$CACHE_DIR"

  have_valid_tarball() {
    [[ -f "$1" ]] && [[ "$(sha256_of "$1")" == "$PYIOS_SHA256" ]]
  }

  if ! have_valid_tarball "$TARBALL"; then
    LOCAL_CANDIDATES=()
    if [[ -n "${PYIOS_SUPPORT_TGZ:-}" ]]; then
      LOCAL_CANDIDATES+=("$PYIOS_SUPPORT_TGZ")
    fi
    LOCAL_CANDIDATES+=(
      "/Users/OA/orca/workspaces/link/ios/build/pyios/support.tgz"
      "$IOS_DIR/build/pyios/support.tgz"
    )

    COPIED=0
    for candidate in "${LOCAL_CANDIDATES[@]}"; do
      if have_valid_tarball "$candidate"; then
        echo "Copying verified Python support archive from local cache: $candidate"
        cp "$candidate" "$TARBALL"
        COPIED=1
        break
      fi
    done

    if [[ "$COPIED" -eq 0 ]]; then
      echo "Downloading BeeWare $PYIOS_FILENAME..."
      curl -fL -C - --retry 3 --retry-delay 2 -o "${TARBALL}.part" "$PYIOS_URL"
      mv "${TARBALL}.part" "$TARBALL"
    fi
  fi

  ACTUAL_SHA256="$(sha256_of "$TARBALL")"
  if [[ "$ACTUAL_SHA256" != "$PYIOS_SHA256" ]]; then
    echo "Error: SHA-256 mismatch for $TARBALL" >&2
    echo "  Expected: $PYIOS_SHA256" >&2
    echo "  Actual:   $ACTUAL_SHA256" >&2
    rm -f "$TARBALL"
    exit 1
  fi

  STAGE_DIR="$(mktemp -d "$BUILD_DIR/pyios-extract.XXXXXX")"
  trap 'rm -rf "$STAGE_DIR"' EXIT
  echo "Extracting Python.xcframework (${PYIOS_VERSION})..."
  tar -xzf "$TARBALL" -C "$STAGE_DIR" Python.xcframework

  if [[ ! -f "$STAGE_DIR/Python.xcframework/Info.plist" ]]; then
    echo "Error: extracted archive did not contain Python.xcframework/Info.plist" >&2
    exit 1
  fi

  rm -rf "$XCFRAMEWORK_DIR"
  mv "$STAGE_DIR/Python.xcframework" "$XCFRAMEWORK_DIR"
  printf '%s\n' "$PYIOS_SHA256" > "$MARKER_FILE"
  rm -rf "$STAGE_DIR"
  trap - EXIT
  echo "Installed Python.xcframework (${PYIOS_VERSION}) -> $XCFRAMEWORK_DIR"
fi

# ---------------------------------------------------------------------------
# TODO (M5/M9, PLAN.md 5.2): Go pan-engine & mediacommon (Pan.xcframework)
# ---------------------------------------------------------------------------
# When implementing M5/M9:
# 1. Export GOPROXY=https://goproxy.cn,https://proxy.golang.org,direct
# 2. Install golang.org/x/mobile/cmd/gomobile and golang.org/x/mobile/cmd/gobind
#    and run `gomobile init`.
# 3. Build "$IOS_DIR/Build/Pan.xcframework" via ios/Scripts/build_pan.sh from a copy
#    of pan/ in "$IOS_DIR/Build/pan" without modifying upstream pan/ files.
echo "TODO (PLAN.md 5.2): gomobile / Pan.xcframework setup is deferred to M5/M9 (not downloaded in M0)."
