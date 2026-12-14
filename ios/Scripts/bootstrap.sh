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
# TODO (M1, PLAN.md 5.1): Embedded CPython 3.13 (Python.xcframework)
# ---------------------------------------------------------------------------
# When implementing M1:
# 1. Download BeeWare Python-Apple-support 3.13-b19 release tarball with retry/resume:
#    https://github.com/beeware/Python-Apple-support/releases/download/3.13-b19/Python-3.13-iOS-support.b19.tar.gz
# 2. Verify pinned SHA-256 checksum before extracting.
# 3. Extract Python.xcframework into "$IOS_DIR/Build/Python.xcframework".
# 4. Pure-Python wheels (yt-dlp, yt-dlp-ejs, requests, segno, certifi, etc.) will be
#    synced by ios/Scripts/sync_python.sh during build phase.
echo "TODO (PLAN.md 5.1): Python.xcframework setup is deferred to M1 (not downloaded in M0)."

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
