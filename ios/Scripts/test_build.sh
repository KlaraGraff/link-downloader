# Sourced by the scripts that build the app. A local build is a test build: it gets its own name and bundle ID
# (see name_test_build.py) and "-test" in its file name. LD_RELEASE_BUILD=1 or a GitHub run makes a release build.
TEST_SUFFIX=-test
if [[ "${LD_RELEASE_BUILD:-}" == 1 || "${GITHUB_ACTIONS:-}" == true ]]; then TEST_SUFFIX=; fi

# A release never gets the name or bundle ID of a test build, for example from Local.xcconfig.
require_release_identity() {
  if [[ -z "$TEST_SUFFIX" && ( "$BUNDLE_ID" == *.test || "$DISPLAY_NAME" == *测试版* ) ]]; then
    echo "Error: this is the name or bundle ID of a test build: $DISPLAY_NAME, $BUNDLE_ID" >&2
    exit 1
  fi
}

# Call this on the built app before it goes into the IPA.
finish_build() {
  if [[ -n "$TEST_SUFFIX" ]]; then
    python3 "$SCRIPT_DIR/name_test_build.py" "$1"
    return
  fi
  # build_local.sh leaves the name and the bundle ID to Xcode, so look at what was built.
  local identity
  identity="$(python3 - "$1/Info.plist" <<'PY'
import plistlib, sys
info = plistlib.load(open(sys.argv[1], "rb"))
print(info["CFBundleIdentifier"], info["CFBundleDisplayName"], sep="\n")
PY
)"
  BUNDLE_ID="$(printf '%s\n' "$identity" | sed -n '1p')"
  DISPLAY_NAME="$(printf '%s\n' "$identity" | sed -n '2p')"
  require_release_identity
}
